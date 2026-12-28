// Register this file at the website root. Firebase web settings are public client configuration.
self.addEventListener('notificationclick',event=>{event.notification.close();event.waitUntil(clients.matchAll({type:'window',includeUncontrolled:true}).then(list=>{for(const client of list){if('focus'in client)return client.focus()}return clients.openWindow('/student.html')}))});
importScripts('https://www.gstatic.com/firebasejs/13.3.0/firebase-app-compat.js','https://www.gstatic.com/firebasejs/13.3.0/firebase-messaging-compat.js');
const config={apiKey:'AIzaSyAxbgjTrxkHiU14c1WKjeYR0Q-kPitnGz0',authDomain:'smartlaundry-342de.firebaseapp.com',projectId:'smartlaundry-342de',storageBucket:'smartlaundry-342de.firebasestorage.app',messagingSenderId:'640242838948',appId:'1:640242838948:web:ca2083d1d7ff45a72ae531',measurementId:'G-45MZD0TE2Q'};
if(config.apiKey&&config.projectId){firebase.initializeApp(config);firebase.messaging()}
